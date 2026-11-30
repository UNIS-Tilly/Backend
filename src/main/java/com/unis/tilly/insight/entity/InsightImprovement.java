package com.unis.tilly.insight.entity;

import com.unis.tilly.global.common.entity.BaseEntity;
import jakarta.persistence.Column;
import jakarta.persistence.Entity;
import jakarta.persistence.GeneratedValue;
import jakarta.persistence.GenerationType;
import jakarta.persistence.Id;
import jakarta.persistence.Table;
import lombok.AccessLevel;
import lombok.Getter;
import lombok.NoArgsConstructor;

// 보완할 부분 (1~2개)
@Entity
@Table(name = "insight_improvements")
@Getter
@NoArgsConstructor(access = AccessLevel.PROTECTED)
public class InsightImprovement extends BaseEntity {

    @Id
    @GeneratedValue(strategy = GenerationType.IDENTITY)
    private Long id;

    @Column(name = "insight_id", nullable = false)
    private Long insightId;

    @Column(nullable = false)
    private int position;

    @Column(nullable = false)
    private String title;

    @Column(nullable = false, columnDefinition = "TEXT")
    private String description;

    public InsightImprovement(Long insightId, int position, String title, String description) {
        this.insightId = insightId;
        this.position = position;
        this.title = title;
        this.description = description;
    }
}
